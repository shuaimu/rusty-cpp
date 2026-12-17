struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

enum E {
    Keep(D),
    Take(D),
}

fn run(e: E) {
    match e {
        E::Keep(_) => println!("{}", 10),
        E::Take(d) => println!("{}", 20),
    }
    println!("{}", 30);
}

fn main() {
    run(E::Keep(D { id: 1 }));
    run(E::Take(D { id: 2 }));
}
