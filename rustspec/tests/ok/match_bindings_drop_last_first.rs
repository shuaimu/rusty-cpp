struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    Two(D, D),
    Three(D, i32, D),
}

fn main() {
    let e = E::Two(D { id: 1 }, D { id: 2 });
    match e {
        E::Two(a, b) => println!("{}", 100),
        E::Three(a, n, b) => println!("{}", n),
    }
    let f = E::Three(D { id: 3 }, 4, D { id: 5 });
    match f {
        E::Two(a, b) => println!("{}", 0),
        E::Three(mut x, n, y) => {
            x.id = x.id + 10;
            println!("{}", 200);
        }
    }
    println!("{}", 300);
}
