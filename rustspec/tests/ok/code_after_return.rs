struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn f(d: D) -> i32 {
    let e = d;
    return 5;
    println!("{}", 6);
    let k: i32 = 7;
    k
}

fn main() {
    println!("{}", f(D { id: 1 }));
}
