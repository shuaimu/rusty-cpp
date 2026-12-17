struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn pair(a: D, x: i32, b: D) -> i32 {
    println!("{}", x);
    a.id + b.id
}

fn main() {
    let r = pair({ println!("{}", 1); D { id: 10 } }, { println!("{}", 2); 5 }, { let t = D { id: 3 }; D { id: 20 } });
    println!("{}", r);
}
